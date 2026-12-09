import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import HostClient

@MainActor
@Suite(.serialized)
struct BoxUpdateOverNetTests {
    @MainActor final class Sent { var messages: [[String: Any]] = [] }

    private func defaults() throws -> UserDefaults { try #require(UserDefaults(suiteName: "boxupdnet-\(UUID().uuidString)")) }

    private func linked(version: String, caps: [String], sent: Sent) -> BoxUpdates.Box {
        BoxUpdates.Box(alias: "upnet-box", version: version, caps: caps, working: false, send: { data in
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { sent.messages.append(object) }
            return true
        })
    }

    private func list(_ fake: FakeSSH, box: BoxUpdates.Box?, updates: BoxUpdates, mine: String? = "0.3.10") throws -> BoxList {
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: fake.root.appendingPathComponent("cache"), connection: { alias in
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: fake.root.appendingPathComponent("conn"))) { FakeHost.pair().client }
        }) { alias, grant in BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary()) }
        list.findMac = { nil }
        list.netBox = { _ in box }
        list.netJobs = { _ in box.map { BoxList.NetJobs(caps: $0.caps) { _ in nil } } }
        list.updates = { updates }
        list.appVersion = { mine }
        list.updateTick = .milliseconds(10)
        list.patience = .milliseconds(200)
        list.add("upnet-box")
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
        let pressed = Task { await list.act(.updateAnyway, on: "upnet-box") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.update } })
        let asked = try #require(sent.messages.first { $0["t"] as? String == UpdateWire.update })
        #expect(asked["version"] as? String == "0.3.10")
        #expect(list.box("upnet-box")?.status == .working("Updating upnet-box to 0.3.10…"))
        updates.answered("upnet-box", UpdateWire.Result(id: asked["id"] as? String ?? "", outcome: .started, line: "updating"))
        updates.linkedUp(linked(version: "0.3.10", caps: [UpdateWire.cap], sent: sent))
        #expect(fake.calls.isEmpty, "the update over KoreNet tried SSH: \(fake.calls)")
        await pressed.value
        #expect(list.box("upnet-box")?.status != .working("Updating upnet-box to 0.3.10…"))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    @Test func aRefusedUpdateOverKoreNetSaysTheBoxsWords() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent), updates: updates)
        let pressed = Task { await list.act(.updateAnyway, on: "upnet-box") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.update } })
        updates.answered("upnet-box", UpdateWire.Result(id: "x", outcome: .failed, line: "no room for it"))
        await pressed.value
        #expect(list.box("upnet-box")?.status == .failed("upnet-box didn't update · no room for it", .update))
        #expect(fake.calls.isEmpty)
    }

    @Test func beforeTheReleaseALinkedBoxSaysWhyPlainly() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.9"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent), updates: updates)
        await list.act(.updateAnyway, on: "upnet-box")
        #expect(!sent.messages.contains { $0["t"] as? String == UpdateWire.update })
        #expect(fake.calls.isEmpty, "linked on KoreNet, SSH was tried: \(fake.calls)")
        #expect(list.box("upnet-box")?.status == .failed("upnet-box updates over KoreNet once Kore 0.3.10 is released", .tryAgain))
    }

    @Test func onlyABoxNotLinkedOnKoreNetFallsBackToSSH() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        let apart = try list(fake, box: nil, updates: updates)
        await apart.act(.updateAnyway, on: "upnet-box")
        #expect(!fake.calls.isEmpty)
        if case .failed(let line, _)? = apart.box("upnet-box")?.status { #expect(line.hasPrefix("Can't reach upnet-box"), "\(line)") } else { Issue.record("not failed") }
        let before = fake.calls.count
        let linkedList = try list(fake, box: linked(version: "0.3.9", caps: [], sent: sent), updates: updates)
        await linkedList.act(.updateAnyway, on: "upnet-box")
        #expect(fake.calls.count == before, "\(fake.calls)")
        #expect(linkedList.box("upnet-box")?.status == .failed("upnet-box's kore-host is too old to update over KoreNet", .tryAgain))
        #expect(sent.messages.isEmpty)
    }

    @Test func aBoxLinkedOverSSHIsAskedOverItsLinkNotSSH() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.10"
        let list = try list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: sent), updates: updates)
        list.linkOnNet = { _ in false }
        let pressed = Task { await list.act(.updateAnyway, on: "upnet-box") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.update } })
        pressed.cancel()
        #expect(fake.calls.isEmpty, "\(fake.calls)")
        let tooOld = try self.list(fake, box: linked(version: "0.3.9", caps: [UpdateWire.cap], sent: Sent()), updates: BoxUpdates(defaults: try defaults()))
        tooOld.linkOnNet = { _ in false }
        tooOld.appVersion = { nil }
        await tooOld.act(.updateAnyway, on: "upnet-box")
        if case .failed(let line, _)? = tooOld.box("upnet-box")?.status { #expect(!line.contains("KoreNet"), "\(line)") }
        #expect(fake.calls.isEmpty, "\(fake.calls)")
        #expect(BoxUpgradeShell.standard.linked)
        let link = list.link("upnet-box")
        let ran = await BoxUpgradeShell.overLink(link, relogin: false, wait: .milliseconds(50))
        #expect(ran.status == BoxUpgradeShell.notLinked && ran.output == BoxList.linkDownLine("upnet-box"))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    @Test func theSettingUpdatesOverKoreNetAndPushesWhenNothingReleasedIsAsNew() async throws {
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.keep = true
        updates.mine = { "0.3.11" }
        updates.mineCommit = { "abc" }
        updates.mineBinary = { _ in throw CocoaError(.fileNoSuchFile) }
        let both = [UpdateWire.cap, UpdateWire.pushCap]
        updates.latest = "0.3.10"
        updates.linkedUp(linked(version: "0.3.10", caps: both, sent: sent))
        let push = try #require(sent.messages.first { $0["t"] as? String == UpdateWire.push })
        #expect(push["version"] as? String == "0.3.11" && push["commit"] as? String == "abc" && push["downgrade"] == nil)
        updates.consider(linked(version: "0.3.10", caps: both, sent: sent))
        #expect(sent.messages.filter { $0["t"] as? String == UpdateWire.push }.count == 1)
        let signed = Sent()
        let fresh = BoxUpdates(defaults: try defaults())
        fresh.keep = true
        fresh.mine = { "0.3.11" }
        fresh.latest = "0.3.11"
        fresh.linkedUp(BoxUpdates.Box(alias: "b2", version: "0.3.10", caps: both, working: false, send: { data in
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { signed.messages.append(object) }
            return true
        }))
        #expect(signed.messages.contains { $0["t"] as? String == UpdateWire.update && $0["version"] as? String == "0.3.11" })
        #expect(!signed.messages.contains { $0["t"] as? String == UpdateWire.push })
        for (version, caps, keep) in [("0.3.12", both, true), ("0.3.9", [UpdateWire.cap], true), ("0.3.9", both, false)] {
            let quiet = Sent()
            let other = BoxUpdates(defaults: try defaults())
            other.keep = keep
            other.mine = { "0.3.11" }
            other.latest = "0.3.9"
            other.linkedUp(BoxUpdates.Box(alias: "b3", version: version, caps: caps, working: false, send: { data in
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { quiet.messages.append(object) }
                return true
            }))
            #expect(!quiet.messages.contains { [UpdateWire.push, UpdateWire.update].contains($0["t"] as? String) }, "\(version) \(caps) \(keep)")
        }
    }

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
        let pressed = Task { await list.act(.updateAnyway, on: "upnet-box") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.push } })
        let push = try #require(sent.messages.first { $0["t"] as? String == UpdateWire.push })
        #expect(push["version"] as? String == "0.3.10" && push["commit"] as? String == String(repeating: "c", count: 40) && push["downgrade"] == nil)
        #expect(!sent.messages.contains { $0["t"] as? String == UpdateWire.update })
        #expect(list.box("upnet-box")?.status == .working("Updating upnet-box to 0.3.10…"))
        let id = try #require(push["id"] as? String)
        let first = await updates.pushPiece(UpdateWire.Get(id: id, name: "kore-host-linux-x86_64", offset: 0))
        let sum = try ReleaseManifest.sha256(build)
        #expect(first.total == bytes.count && first.sha256 == sum)
        let second = await updates.pushPiece(UpdateWire.Get(id: id, name: "kore-host-linux-x86_64", offset: UpdateWire.pieceSize))
        #expect(second.sha256 == nil)
        #expect((Data(base64Encoded: first.data) ?? Data()) + (Data(base64Encoded: second.data) ?? Data()) == bytes)
        #expect(await updates.pushPiece(UpdateWire.Get(id: id, name: "../../etc/passwd", offset: 0)).total == 0)
        #expect(await updates.pushPiece(UpdateWire.Get(id: "other", name: "kore-host-linux-x86_64", offset: 0)).total == 0)
        #expect(fake.calls.isEmpty, "the push tried SSH: \(fake.calls)")
        updates.answered("upnet-box", UpdateWire.Result(id: id, outcome: .started, line: "updating to 0.3.10"))
        updates.linkedUp(linked(version: "0.3.10", caps: [UpdateWire.cap, UpdateWire.pushCap], sent: sent))
        await pressed.value
        #expect(!FileManager.default.fileExists(atPath: build.path))
        #expect(!updates.isPush(id))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    @Test func anOlderBuildThanTheBoxsGoesOnlyWhenPicked() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let sent = Sent()
        let updates = BoxUpdates(defaults: try defaults())
        updates.latest = "0.3.9"
        let list = try list(fake, box: linked(version: "0.3.11", caps: [UpdateWire.cap, UpdateWire.pushCap], sent: sent), updates: updates)
        list.pushBinary = { _ in throw CocoaError(.fileNoSuchFile) }
        await list.act(.updateAnyway, on: "upnet-box")
        #expect(sent.messages.isEmpty)
        #expect(list.box("upnet-box")?.status == .failed("upnet-box has kore-host 0.3.11, newer than this Mac's 0.3.10", .updateOlder("0.3.10")))
        #expect(BoxFix.updateOlder("0.3.10").title == "Put 0.3.10 there")
        let picked = Task { await list.act(.updateOlder("0.3.10"), on: "upnet-box") }
        #expect(await until { sent.messages.contains { $0["t"] as? String == UpdateWire.push } })
        #expect(sent.messages.first { $0["t"] as? String == UpdateWire.push }?["downgrade"] as? Bool == true)
        updates.answered("upnet-box", UpdateWire.Result(id: "x", outcome: .failed, line: "no room"))
        await picked.value
        #expect(fake.calls.isEmpty)
    }

    @Test func aStoppedCopyOnKoreNetWithoutPipesSaysToUpdate() {
        var box = SyncBox.via("/usr/bin/false", alias: "upnet-box", base: nil)
        box.pipe = SyncBox.PipeLink(usable: { false }, eCommand: { nil }, needs: { BoxPipe.needsUpdateLine("upnet-box") })
        #expect(box.stopped(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") == BoxPipe.needsUpdateLine("upnet-box"))
        #expect(box.stopped(status: 255, said: "Host key verification failed.") == BoxPipe.needsUpdateLine("upnet-box"))
        #expect(box.rsyncOptions(false) == ["-e", "/usr/bin/false"])
        box.pipe?.needs = { nil }
        #expect(box.stopped(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") == "upnet-box can't be reached over SSH right now")
        #expect(box.stopped(status: 23, said: "rsync: open \"/x\" failed: Permission denied (13)") == BoxCopyWords.line(.permission, box: "upnet-box"))
        #expect(box.rsyncOptions(false).first == "-e" && box.rsyncOptions(false) != ["-e", "/usr/bin/false"])
    }
}
