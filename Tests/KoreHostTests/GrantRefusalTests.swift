import Foundation
import KoreNet
import KoreTrust
import Synchronization
import Testing
import src

@testable import KoreHost
@testable import LinkProtocol

@Suite("korenet grants per verb", .serialized)
@MainActor
struct GrantRefusalTests {
    func up(_ rig: NetRig, _ device: Device) async throws -> Dialled {
        let dialled = try rig.dial(device, route: .tailnet, whois: nil)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    static func asks(folder: String) throws -> [(kind: String, data: Data)] {
        var pipe = ControlArgs()
        pipe.argv = ["rsync", "--server", "-r", ".", folder + "/"]
        return [
            (JobWire.ask, StreamWire.encode(JobWire.Ask(id: "j", job: .detect))),
            (UpdateWire.update, StreamWire.encode(UpdateWire.Update(id: "u", version: "99.0.0", by: "x"))),
            (UpdateWire.keep, StreamWire.encode(UpdateWire.Keep(on: true, by: "x"))),
            (UpdateWire.push, StreamWire.encode(UpdateWire.Push(id: "p", version: "99.0.0", commit: nil, by: "x"))),
            (PtyOpen.type, StreamWire.encode(PtyOpen(id: "t", cwd: folder, cols: 80, rows: 24, shell: "/bin/sh"))),
            ("chat.call", StreamWire.encode(ChatCall(id: "c", chatId: "none", command: .interrupt))),
            (ControlKind.pipeOpen.rawValue, try LinkMessage.cmd(id: "o", .control(.pipeOpen, pipe)).encoded()),
        ]
    }

    static func field(_ key: String, _ data: Data) -> String? {
        guard let value = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?[key] else { return nil }
        if let text = value as? String { return text }
        if let flag = value as? Bool { return flag ? "true" : "false" }
        return "\(value)"
    }

    @Test func aPhoneEvenWithFullControlAndALowerGrantGetNoneOfThem() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let ran = Mutex(0)
        rig.rig.host.jobRun = { _, _, _, _ in ran.withLock { $0 += 1 }; return (0, "") }
        rig.rig.host.updateSpawn = { _, _ in ran.withLock { $0 += 1 }; return nil }
        let journal = Journal()
        let owner = Device("owner")
        try rig.allow(owner)
        let phone = Device("pixel", kind: .phone), lesser = Device("other-mac")
        try rig.allow(phone, issuedBy: owner.id)
        try rig.allow(lesser, owner: false)
        let folder = rig.rig.folder.path
        for (device, abilities) in [(phone, [Ability.read, .ask, .run]), (lesser, [Ability.read, .ask])] {
            let dialled = try await up(rig, device)
            try rig.store.book.update { book in
                for i in book.indices where book[i].id == device.id { book[i].abilities = Ability(abilities) }
            }
            let id = device.id.uuidString.lowercased()
            for ask in try Self.asks(folder: folder) {
                try dialled.sendRaw(ask.data)
                let said = "kind=\(ask.kind)"
                try await dialled.until { journal.audit("denied").contains { $0.contains("device=\(id)") && $0.contains(said) } || dialled.closed != nil }
                #expect(journal.audit("denied").contains { $0.contains("device=\(id)") && $0.contains(said) }, "\(device.name): \(ask.kind) not refused")
                guard let asked = Self.field("id", ask.data) else { continue }
                try await dialled.until { dialled.got.contains { Self.field("id", $0) == asked } || dialled.closed != nil }
                let answer = dialled.got.first { Self.field("id", $0) == asked }
                #expect(answer != nil, "\(device.name): \(ask.kind) not answered")
                #expect(answer.map { Self.field("ok", $0) != "true" } ?? true, "\(device.name): \(ask.kind) answered ok")
            }
        }
        #expect(ran.withLock { $0 } == 0, "a refused verb ran")
    }
}
