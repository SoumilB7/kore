import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import HostClient

/// 0.3.10, the owner's live check: mybox linked on KoreNet, its SSH alias dead (a stale tunnel).
/// Update went over SSH ("this goes over SSH, and SSH doesn't answer"). Now it goes over the link
/// (`host.update`) and SSH is only the fallback; a fallback that can't answer says why plainly.
@MainActor
@Suite(.serialized)
struct BoxUpdateOverNetTests {
    /// What the box's link was sent.
    @MainActor final class Sent { var messages: [[String: Any]] = [] }

    private func defaults() throws -> UserDefaults { try #require(UserDefaults(suiteName: "boxupdnet-\(UUID().uuidString)")) }

    private func linked(version: String, caps: [String], sent: Sent) -> BoxUpdates.Box {
        BoxUpdates.Box(alias: "mybox", version: version, caps: caps, working: false, send: { data in
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { sent.messages.append(object) }
            return true
        })
    }

    /// A list whose SSH is dead (exit 255, as a stale tunnel's ssh) and whose box is linked on
    /// KoreNet as `box` says (nil: not linked there).
    private func list(_ fake: FakeSSH, box: BoxUpdates.Box?, updates: BoxUpdates, mine: String? = "0.3.10") throws -> BoxList {
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: fake.root.appendingPathComponent("cache"), connection: { alias in
            // Never dialled to anything real: a link that never answers.
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: fake.root.appendingPathComponent("conn"))) { FakeHost.pair().client }
        }) { alias, grant in BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary()) }
        list.findMac = { nil }
        list.netBox = { _ in box }
        list.updates = { updates }
        list.appVersion = { mine }
        list.updateTick = .milliseconds(10)
        list.patience = .milliseconds(200)
        list.add("mybox")
        return list
    }

    private func deadSSH() throws -> FakeSSH { try FakeSSH(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") }

    @Test func updateGoesOverKoreNetNotSSH() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        let box = linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent)
        let list = try list(fake, box: box, updates: updates)
        let pressed = Task { await list.act(.updateAnyway, on: "mybox") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.update } })
        let asked = try #require(sent.messages.first { $0["t"] as? String == UpdateWire.update })
        #expect(asked["version"] as? String == "0.3.10")
        #expect(list.box("mybox")?.status == .working("Updating mybox to 0.3.10…"))
        // The box takes it and comes back on 0.3.10: the line moves on, and SSH was never tried.
        updates.answered("mybox", UpdateWire.Result(id: asked["id"] as? String ?? "", outcome: .started, line: "updating"))
        updates.linkedUp(linked(version: "0.3.10", caps: [UpdateWire.cap], sent: sent))
        #expect(fake.calls.isEmpty, "the update over KoreNet tried SSH: \(fake.calls)")
        await pressed.value
        #expect(list.box("mybox")?.status != .working("Updating mybox to 0.3.10…"))
        // Only the look after it (the probe's machine facts, beside the link) may try SSH.
        #expect(fake.calls.allSatisfy { $0.hasSuffix("# kore: detect") }, "\(fake.calls)")
    }

    @Test func aRefusedUpdateOverKoreNetSaysTheBoxsWords() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent), updates: updates)
        let pressed = Task { await list.act(.updateAnyway, on: "mybox") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.update } })
        updates.answered("mybox", UpdateWire.Result(id: "x", outcome: .failed, line: "no room for it"))
        await pressed.value
        #expect(list.box("mybox")?.status == .failed("mybox didn't update · no room for it", .update))
        #expect(fake.calls.isEmpty)
    }

    /// This Kore before its release: nothing newer to take over KoreNet, so SSH is the way, and
    /// it's dead: one plain line, never "Can't reach mybox" with the box linked.
    @Test func beforeTheReleaseADeadSSHSaysWhyPlainly() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.9"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent), updates: updates)
        await list.act(.updateAnyway, on: "mybox")
        #expect(!sent.messages.contains { $0["t"] as? String == UpdateWire.update })
        #expect(!fake.calls.isEmpty, "SSH tried as the fallback")
        #expect(list.box("mybox")?.status == .failed("mybox updates over KoreNet once Kore 0.3.10 is released · SSH, the way to it before then, doesn't answer", .tryAgain))
    }

    /// A box whose kore-host can't take an update over its link (or that isn't linked on KoreNet):
    /// SSH, as before.
    @Test func noUpdateOverTheLinkFallsBackToSSH() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        for box in [linked(version: "0.3.9", caps: [], sent: sent), nil] {
            let list = try list(fake, box: box, updates: updates)
            await list.act(.updateAnyway, on: "mybox")
            #expect(!fake.calls.isEmpty)
            if case .failed(let line, _)? = list.box("mybox")?.status { #expect(line.hasPrefix("Can't reach mybox"), "\(line)") } else { Issue.record("not failed") }
        }
        #expect(sent.messages.isEmpty)
    }

    // MARK: This Mac's own build, pushed (the owner's OK, 2026-11-28)

    /// This Kore before its release, the box taking pushes: this Mac's build goes over the link,
    /// piece by piece with its checksum, and SSH is never tried for it.
    @Test func beforeTheReleaseUpdatePushesThisMacsBuildOverKoreNet() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.9"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap, UpdateWire.pushCap], sent: sent), updates: updates)
        let build = fake.root.appendingPathComponent("kore-host-linux-x86_64")
        let bytes = Data((0..<(UpdateWire.pieceSize + 10)).map { UInt8($0 % 251) })
        try bytes.write(to: build)
        list.buildCommit = { String(repeating: "c", count: 40) }
        list.pushBinary = { platform in
            #expect(platform == "linux-x86_64")
            return (build, true)
        }
        let pressed = Task { await list.act(.updateAnyway, on: "mybox") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.push } })
        let push = try #require(sent.messages.first { $0["t"] as? String == UpdateWire.push })
        #expect(push["version"] as? String == "0.3.10" && push["commit"] as? String == String(repeating: "c", count: 40) && push["downgrade"] == nil)
        #expect(!sent.messages.contains { $0["t"] as? String == UpdateWire.update })
        #expect(list.box("mybox")?.status == .working("Updating mybox to 0.3.10…"))
        let id = try #require(push["id"] as? String)
        // The box asks for its platform's build: two pieces, the first with the file's SHA-256.
        let first = await updates.pushPiece(UpdateWire.Get(id: id, name: "kore-host-linux-x86_64", offset: 0))
        let sum = try ReleaseManifest.sha256(build)
        #expect(first.total == bytes.count && first.sha256 == sum)
        let second = await updates.pushPiece(UpdateWire.Get(id: id, name: "kore-host-linux-x86_64", offset: UpdateWire.pieceSize))
        #expect(second.sha256 == nil)
        #expect((Data(base64Encoded: first.data) ?? Data()) + (Data(base64Encoded: second.data) ?? Data()) == bytes)
        // Only a platform's build, only for this push.
        #expect(await updates.pushPiece(UpdateWire.Get(id: id, name: "../../etc/passwd", offset: 0)).total == 0)
        #expect(await updates.pushPiece(UpdateWire.Get(id: "other", name: "kore-host-linux-x86_64", offset: 0)).total == 0)
        #expect(fake.calls.isEmpty, "the push tried SSH: \(fake.calls)")
        // It restarts on 0.3.10: the line moves on, the build got for it goes.
        updates.answered("mybox", UpdateWire.Result(id: id, outcome: .started, line: "updating to 0.3.10"))
        updates.linkedUp(linked(version: "0.3.10", caps: [UpdateWire.cap, UpdateWire.pushCap], sent: sent))
        await pressed.value
        #expect(!FileManager.default.fileExists(atPath: build.path))
        #expect(!updates.isPush(id))
        #expect(fake.calls.allSatisfy { $0.hasSuffix("# kore: detect") }, "\(fake.calls)")
    }

    /// A box on a newer kore-host than this Mac's: nothing goes until the owner picks the older one.
    @Test func anOlderBuildThanTheBoxsGoesOnlyWhenPicked() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.9"
        let list = try list(fake, box: linked(version: "0.3.11", caps: [UpdateWire.cap, UpdateWire.pushCap], sent: sent), updates: updates)
        list.pushBinary = { _ in throw CocoaError(.fileNoSuchFile) }
        await list.act(.updateAnyway, on: "mybox")
        #expect(sent.messages.isEmpty)
        #expect(list.box("mybox")?.status == .failed("mybox has kore-host 0.3.11, newer than this Mac's 0.3.10", .updateOlder("0.3.10")))
        #expect(BoxFix.updateOlder("0.3.10").title == "Put 0.3.10 there")
        let picked = Task { await list.act(.updateOlder("0.3.10"), on: "mybox") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.push } })
        #expect(sent.messages.first { $0["t"] as? String == UpdateWire.push }?["downgrade"] as? Bool == true)
        updates.answered("mybox", UpdateWire.Result(id: "x", outcome: .failed, line: "no room"))
        await picked.value
        #expect(fake.calls.isEmpty)
    }

    @Test func aStoppedCopyOnKoreNetWithoutPipesSaysToUpdate() {
        var box = SyncBox.via("/usr/bin/false", alias: "mybox", base: nil)
        box.pipe = SyncBox.PipeLink(usable: { false }, eCommand: { nil }, needs: { BoxPipe.needsUpdateLine("mybox") })
        #expect(box.stopped(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") == BoxPipe.needsUpdateLine("mybox"))
        #expect(box.stopped(status: 255, said: "Host key verification failed.") == BoxPipe.needsUpdateLine("mybox"))
        // Not SSH's failure: as before.
        #expect(box.stopped(status: 23, said: "rsync: open \"/x\" failed: Permission denied (13)") == BoxCopyWords.line(.permission, box: "mybox"))
        // Linked with pipes, or not on KoreNet: as before.
        box.pipe?.needs = { nil }
        #expect(box.stopped(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") == "mybox can't be reached over SSH right now")
    }
}
