import Foundation
import KoreCore
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@MainActor
final class FakeLinkDevice {
    let end: LiveEnd
    private var serial = 0

    init(_ rig: NetRig, _ device: Device) async throws {
        end = try NetPhoneHostTests().dial(rig, device)
        try await end.next("attn.state")
    }

    func control(_ kind: ControlKind, _ args: ControlArgs) async throws -> (ok: Bool, code: ResultCode?, message: String?) {
        serial += 1
        let id = "fake-\(serial)"
        end.send(String(decoding: try LinkMessage.cmd(id: id, .control(kind, args)).encoded(), as: UTF8.self))
        let reply = try await end.next("result", id: id)
        return (reply["ok"] as? Bool == true, (reply["code"] as? String).flatMap(ResultCode.init(rawValue:)), reply["message"] as? String)
    }

    static func side(_ phase: SidePhase, _ folder: String) -> ControlArgs {
        var args = ControlArgs(folder: folder, phase: phase.rawValue, gen: 0, moveId: "f1f1f1f1-0000-4000-8000-000000000001", host: "Pixel")
        args.side = "mac"
        return args
    }
}

@MainActor
struct FakeService {
    let rig: HostRig
    let name: String
    let pass: String

    func send(_ chat: String, _ text: String) -> BoxToolResult {
        rig.host.serviceSent(BoxServiceSend(service: name, pass: pass, chat: chat, text: text, when: "now"), peer: getpid())
    }
}

@Suite("a phone or a service while a window is held", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeldOtherClientsTests {
    @Test func aPhoneCantSwitchAWindowButTheMacItCameFromCan() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("studio"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.allow(phone, issuedBy: mac.id)
        let folder = HostDaemon.standard(rig.rig.folder.path)
        let fromPhone = try await FakeLinkDevice(rig, phone)
        let refused = try await fromPhone.control(.windowSide, FakeLinkDevice.side(.prepare, folder))
        #expect(!refused.ok && refused.code == .deniedControl, "\(refused)")
        #expect(rig.rig.host.sides?.side(of: folder) == nil, "nothing held")

        let fromMac = try await FakeLinkDevice(rig, mac)
        let prepared = try await fromMac.control(.windowSide, FakeLinkDevice.side(.prepare, folder))
        #expect(prepared.ok, "\(prepared)")
        #expect(rig.rig.host.sides?.side(of: folder)?.side.pending?.op == "f1f1f1f1-0000-4000-8000-000000000001")
        let late = try await fromPhone.control(.windowSide, FakeLinkDevice.side(.abort, folder))
        #expect(!late.ok && rig.rig.host.sides?.side(of: folder)?.side.pending != nil, "a phone can't end a Mac's switch either")
    }

    @Test func aServiceSendIntoAHeldWindowIsRefusedAndLandsOnceItsBack() async throws {
        let suite = HostArsenalTests.HostServiceSendTests()
        let (rig, target, owner, _) = try suite.rig()
        defer { rig.finish() }
        let (_, pass) = try suite.grant(rig, owner, "watcher")
        let service = FakeService(rig: rig, name: "watcher", pass: pass)
        let folder = HostDaemon.standard(target.record.folder)
        let sides = try #require(rig.host.sides)
        try sides.put(folder, WindowSide(host: "mac", name: "Studio", gen: 1, op: "f1f1f1f1-0000-4000-8000-000000000001"))
        let held = service.send(target.id, "Build failed on main")
        #expect(!held.ok && held.text == "On Studio · switch the window to run it here", "\(held.text)")
        #expect(!suite.tagged(target, "watcher", "Build failed on main"))

        try sides.put(folder, WindowSide(gen: 2, op: "f2f2f2f2-0000-4000-8000-000000000002"))
        let back = service.send(target.id, "Build failed on main")
        #expect(back.ok, "\(back.text)")
        try await until { suite.tagged(target, "watcher", "Build failed on main") }
    }
}
